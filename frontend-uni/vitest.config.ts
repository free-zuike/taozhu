// vitest 独立配置：不加载 vite.config.ts（uni 的 vue 插件链在纯 node 环境解析不了
// vue/compiler-sfc）。单测只覆盖 src/utils 下的纯逻辑（金额/日期/模板渲染），不碰 SFC。
import { defineConfig } from 'vitest/config';

export default defineConfig({
  test: {
    include: ['src/utils/__tests__/**/*.test.ts'],
    environment: 'node',
  },
});
